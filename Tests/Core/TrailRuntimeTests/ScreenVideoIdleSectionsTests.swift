import Testing
@testable import TrailRuntime

@Suite("ScreenVideoIdleSections")
struct ScreenVideoIdleSectionsTests {
    enum Reading {
        case normal, foreground, device, session, generation, mutation, geometry, app, fingerprint
        case loading, blank, transitioning, progress, alert, dialog, systemWindow, keyboard, key
        case keyboardVisible, textOnly, disabled, offscreen, obscured, unknownPresence, agent
        case truncated, omitted, noFingerprint, repeatedID, stale
    }

    @Test("Only the next completed gesture confirms the actual span and arms another one")
    func boundedByGestures() throws {
        var sections = ScreenVideoIdleSections()
        try sections.read([1, 2, 3])
        sections.gesture()
        #expect(sections.intervals == [])

        try sections.read([10, 1_000_000_010, 2_000_000_010], latency: 400_000_000)
        #expect(sections.intervals == [])
        sections.beginInteraction()
        #expect(sections.intervals == [])
        sections.endInteraction(succeeded: true)
        #expect(sections.intervals == [10..<2_000_000_010])

        try sections.read([3_000_000_000, 3_100_000_000, 3_200_000_000, 3_300_000_000], .foreground)
        sections.gesture()
        #expect(sections.intervals == [10..<2_000_000_010, 3_000_000_000..<3_300_000_000])
    }

    @Test("Two observations cannot establish a section")
    func tooFew() throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2])
        sections.gesture()
        #expect(sections.intervals == [])
    }

    @Test("A lightweight response bridges complete reads without establishing or extending a pause")
    func responsiveSurface() throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([10])
        sections.responded(at: 800_000_010, captured: 800_000_110)
        try sections.read([1_600_000_010])
        sections.responded(at: 2_400_000_010, captured: 2_400_000_110)
        try sections.read([3_200_000_010])
        sections.responded(at: 4_000_000_010, captured: 4_000_000_110)
        sections.beginInteraction(at: 4_500_000_010)
        sections.endInteraction(succeeded: true)
        #expect(sections.intervals == [10..<3_200_000_010])
    }

    @Test("An unanswered probe loses the entire pending span")
    func lostRead() throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([10, 20, 30])
        sections.discardObservations()
        try sections.read([40, 50])
        sections.responded(at: 60, captured: 160)
        sections.gesture()
        #expect(sections.intervals.isEmpty)
    }

    enum Interruption: CaseIterable {
        case failed, interrupted, cancelledDuringGesture, overlapping, unmatchedEnd
    }

    @Test("An interruption discards pending evidence, disarms and preserves confirmed spans",
          arguments: Interruption.allCases)
    func interruption(_ event: Interruption) throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3])
        sections.gesture()
        try sections.read([4, 5, 6])
        switch event {
        case .failed:
            sections.beginInteraction()
            sections.endInteraction(succeeded: false)
        case .interrupted:
            sections.interrupt()
        case .cancelledDuringGesture:
            sections.beginInteraction()
            sections.interrupt()
            sections.endInteraction(succeeded: true)
        case .overlapping:
            sections.beginInteraction()
            sections.gesture()
            sections.endInteraction(succeeded: true)
        case .unmatchedEnd:
            sections.endInteraction(succeeded: true)
        }
        try sections.read([7, 8, 9])
        sections.gesture()
        #expect(sections.intervals == [1..<3])
    }

    @Test("Changes in provenance or screen content start a fresh span", arguments: [
        Reading.device, .session, .generation, .mutation, .geometry, .app, .fingerprint,
    ])
    func changed(_ change: Reading) throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3])
        try sections.read([4, 5, 6], change)
        sections.gesture()
        #expect(sections.intervals == [4..<6])
    }

    @Test("A suspect read breaks a candidate even when the fingerprint stays the same", arguments: [
        Reading.loading, .blank, .transitioning, .progress, .alert, .dialog, .systemWindow,
        .keyboard, .key, .keyboardVisible, .textOnly, .disabled, .offscreen, .obscured,
        .unknownPresence, .agent, .truncated, .omitted, .noFingerprint, .repeatedID, .stale,
    ])
    func suspect(_ reading: Reading) throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3])
        try sections.read([4], reading)
        try sections.read([5, 6])
        sections.gesture()
        #expect(sections.intervals == [])
    }

    @Test("A slow observation cannot be the start of the next span")
    func slow() throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3])
        try sections.read([4], latency: 400_000_001)
        try sections.read([5, 6, 7])
        sections.gesture()
        #expect(sections.intervals == [5..<7])
    }

    @Test("A gap over one second starts a new span")
    func gap() throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3, 1_000_000_004, 1_000_000_005, 1_000_000_006])
        sections.gesture()
        #expect(sections.intervals == [1_000_000_004..<1_000_000_006])
    }

    @Test("A gap on either clock breaks the span", arguments: [
        (UInt64(4), UInt64(1_000_000_004)), (1_000_000_004, 4),
    ])
    func oneClockGap(recording: UInt64, monotonic: UInt64) throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3])
        sections.observe(try Reading.normal.snapshot(monotonic), at: recording, latency: 0)
        sections.gesture()
        #expect(sections.intervals == [])
    }

    @Test("A fresh snapshot at a repeated or earlier recording time cannot close a span",
          arguments: [UInt64(3), 2, 0])
    func badTime(_ time: UInt64) throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        try sections.read([1, 2, 3])
        sections.observe(try Reading.normal.snapshot(4), at: time, latency: 0)
        sections.gesture()
        #expect(sections.intervals == [])
    }

    @Test("The interval budget preserves the earliest confirmed spans")
    func limit() throws {
        var sections = ScreenVideoIdleSections()
        sections.gesture()
        for index in UInt64(0)...1_024 {
            let start = index * 3
            try sections.read([start, start + 1, start + 2])
            sections.gesture()
        }
        #expect(sections.intervals.count == 1_024)
        #expect(sections.intervals.first == 0..<2)
        #expect(sections.intervals.last == 3_069..<3_071)
    }

    @Suite("ScreenVideoIdleEvidence")
    struct Evidence {
        private let evidence = ScreenVideoIdleEvidence()
        private let app = "com.example.app"

        init() {
            evidence.enable(applicationID: app)
        }

        @Test("The closing gesture must start after the last sample and within one second", arguments: [
            (UInt64(2), false), (3, false), (4, true), (1_000_000_003, true), (1_000_000_004, false),
        ])
        func closingGesture(time: UInt64, confirmed: Bool) throws {
            #expect(evidence.observation == nil)
            let window = try gesture(at: 0)
            try read([1, 2, 3], in: window)
            _ = try gesture(at: time)
            #expect(evidence.intervals == [])
            evidence.close()
            let expected: [Range<UInt64>] = confirmed ? [1..<3] : []
            #expect(evidence.intervals == expected)
        }

        @Test("A late read or interruption cannot alter a newer observation window", arguments: [false, true])
        func staleCallback(interruption: Bool) throws {
            let previous = try gesture(at: 0)
            let current = try gesture(at: 1)
            #expect(current != previous)
            try read([2, 3], in: current)
            if interruption {
                evidence.interrupt(previous)
            } else {
                evidence.observe(previous, foreground: nil, snapshot: try Reading.normal.snapshot(4), at: 4, latency: 0)
            }
            #expect(evidence.observation == current)
            try read([5], in: current)
            _ = try gesture(at: 6)
            evidence.close()
            #expect(evidence.intervals == [2..<5])
        }

        @Test("Interrupting the active window drops the candidate and permits a fresh foreground")
        func interruptCurrent() throws {
            let window = try gesture(at: 0)
            try read([1, 2, 3], in: window)
            evidence.interrupt(window)
            #expect(evidence.observation == nil)
            evidence.beginInteraction(at: 4)
            let next = try #require(evidence.interaction)
            let front = try #require(foreground(sequence: 2))
            #expect(evidence.arm(next, foreground: front))
            evidence.close()
            #expect(evidence.intervals == [])
        }

        @Test("A foreground revision change invalidates a read or its final confirmation", arguments: [
            (UInt64(1), UInt64(3), false), (1, 3, true), (2, 1, false), (2, 1, true),
        ])
        func foregroundChanged(generation: UInt64, sequence: UInt64, atConfirmation: Bool) throws {
            let window = try gesture(at: 0)
            try read([1, 2, 3], in: window)
            let returned = try #require(foreground(generation: generation, sequence: sequence))
            if atConfirmation {
                evidence.beginInteraction(at: 4)
                let closing = try #require(evidence.interaction)
                #expect(!evidence.arm(closing, foreground: returned))
            } else {
                evidence.observe(window, foreground: returned, snapshot: try Reading.normal.snapshot(4), at: 4, latency: 0)
            }
            #expect(evidence.observation == nil)
            #expect(evidence.interaction == nil)
            evidence.close()
            #expect(evidence.intervals == [])
        }

        @Test("An overlapped gesture loses its candidate and its completion cannot arm the next gesture")
        func overlapping() throws {
            let window = try gesture(at: 0)
            try read([1, 2, 3], in: window)
            evidence.beginInteraction(at: 4)
            let interrupted = try #require(evidence.interaction)
            evidence.beginInteraction(at: 5)
            #expect(evidence.interaction == nil)
            let next = try gesture(at: 6)
            let front = try #require(foreground())
            #expect(!evidence.arm(interrupted, foreground: front))
            #expect(evidence.observation == next)
            evidence.close()
            #expect(evidence.intervals == [])
        }

        @Test("Only closing a complete timeline publishes confirmed spans", arguments: [false, true])
        func finish(invalidate: Bool) throws {
            let first = try gesture(at: 0)
            try read([1, 2, 3], in: first)
            let second = try gesture(at: 4)
            try read([5, 6, 7], in: second)
            if invalidate { evidence.invalidate() }
            evidence.close()
            evidence.enable(applicationID: app)
            evidence.beginInteraction(at: 8)
            #expect(evidence.interaction == nil)
            #expect(evidence.observation == nil)
            let expected: [Range<UInt64>] = invalidate ? [] : [1..<3]
            #expect(evidence.intervals == expected)
        }

        @Test("Foreground evidence needs a healthy single-app surface with a known revision")
        func uncertainForeground() {
            #expect(foreground(surface: .home) == nil)
            #expect(foreground(visible: [app, "com.example.other"]) == nil)
            #expect(foreground(health: .recovering) == nil)
            #expect(foreground(failure: .timeout) == nil)
            #expect(foreground(generation: nil) == nil)
            #expect(foreground(sequence: nil) == nil)
        }

        private func gesture(at time: UInt64) throws -> ScreenVideoIdleEvidence.Window {
            evidence.beginInteraction(at: time)
            let window = try #require(evidence.interaction)
            #expect(evidence.observation == nil)
            let front = try #require(foreground())
            try #require(evidence.arm(window, foreground: front))
            #expect(evidence.observation == window)
            return window
        }

        private func read(_ times: [UInt64], in window: ScreenVideoIdleEvidence.Window) throws {
            let front = try #require(foreground())
            for time in times {
                evidence.observe(window, foreground: front, snapshot: try Reading.normal.snapshot(time), at: time, latency: 0)
            }
        }

        private func foreground(
            surface: ApplicationSurface? = nil, visible: [String]? = nil,
            health: ApplicationContextHealth = .healthy, failure: TrailErrorCode? = nil,
            generation: UInt64? = 1, sequence: UInt64? = 1
        ) -> ScreenVideoForeground? {
            ScreenVideoForeground(ApplicationContextSnapshot(
                surface: surface ?? .application(app), visibleApplicationIDs: visible ?? [app],
                selectedApplicationID: nil, applicationPresence: nil, generation: generation, sequence: sequence,
                observedAtMonotonicNanoseconds: 0, health: health, lastFailureCode: failure, metrics: .init()
            ))
        }
    }
}

private extension ScreenVideoIdleSections {
    mutating func gesture() {
        beginInteraction()
        endInteraction(succeeded: true)
    }

    mutating func read(
        _ times: [UInt64], _ reading: ScreenVideoIdleSectionsTests.Reading = .normal, latency: UInt64 = 0
    ) throws {
        for time in times {
            observe(try reading.snapshot(time), at: time, latency: latency)
        }
    }
}

private extension ScreenVideoIdleSectionsTests.Reading {
    func snapshot(_ time: UInt64) throws -> PerceptionSnapshot {
        let viewport = try ScreenRect(x: 0, y: 0, width: 300, height: 600)
        let control = try ScreenRect(x: 10, y: self == .offscreen ? 700 : 10, width: 60, height: 40)
        var elements = [PerceptionElement(node: PlatformPerceptionNode(
            index: 0, parentIndex: nil, role: self == .textOnly ? .text : .button, platformRole: "Control",
            frameInScreenPoints: control, enabled: self != .disabled
        ), depth: 0, stableID: "control")]
        let overlay: (PerceptionRole, String)? = switch self {
        case .progress: (.progressIndicator, "ProgressBar")
        case .alert: (.other, "AXAlert")
        case .dialog: (.window, "Dialog")
        case .systemWindow: (.window, "Window")
        case .keyboard: (.keyboard, "Keyboard")
        case .key: (.key, "Key")
        default: nil
        }
        if let (role, platformRole) = overlay {
            elements.append(PerceptionElement(node: PlatformPerceptionNode(
                index: 1, parentIndex: 0, role: role, platformRole: platformRole,
                frameInScreenPoints: viewport, enabled: true,
                systemOwner: self == .systemWindow ? "com.example.system" : nil
            ), depth: 1, stableID: "overlay"))
        }
        let readiness: PerceptionReadiness = switch self {
        case .loading: .loading
        case .blank: .blank
        case .transitioning: .transitioning
        default: .ready
        }
        let presence: ApplicationPresence? = switch self {
        case .foreground: .foreground
        case .obscured: .obscured
        case .unknownPresence: .unknown
        default: nil
        }
        return try PerceptionSnapshot(
            snapshotID: "read-\(self == .repeatedID ? 3 : time)",
            projection: self == .agent ? .agent : .canonical,
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: self == .device ? "two" : "one"),
            applicationID: self == .app ? "com.example.other" : "com.example.app",
            geometry: ScreenGeometry(viewportInScreenPoints: viewport, scale: self == .geometry ? 2 : 1),
            quality: self == .truncated ? .truncated : .complete,
            truncated: self == .truncated, truncationReason: nil, omittedElementCount: self == .omitted ? 1 : 0,
            keyboardVisible: self == .keyboardVisible, readiness: readiness, elements: elements, presence: presence,
            sessionID: self == .session ? "other" : "session", generation: self == .generation ? 2 : 1,
            mutationSequence: self == .mutation ? 2 : 1,
            capturedAtMonotonicNanoseconds: 100 + (self == .stale ? 3 : time),
            semanticFingerprint: self == .noFingerprint ? "" : (self == .fingerprint ? "other" : "ready")
        )
    }
}

@Suite("ScreenVideoIdleEvidence without an app")
struct ScreenVideoIdleEvidenceWithoutAppTests {
    private let evidence = ScreenVideoIdleEvidence()

    init() {
        evidence.enable(applicationID: nil)
    }

    @Test("The time between two completed gestures becomes a candidate for the pictures to confirm")
    func betweenGestures() throws {
        let first = try gesture(at: 0, listening: 100)
        #expect(first.applicationID == nil)
        _ = try gesture(at: 5_000, listening: 5_100)
        _ = try gesture(at: 9_000, listening: 9_200)
        evidence.close()
        #expect(evidence.intervals == [100..<5_000, 5_100..<9_000])
    }

    @Test("An interruption, an overlapping gesture or a late window leave no candidate")
    func interrupted() throws {
        let window = try gesture(at: 0, listening: 100)
        evidence.interrupt(window)
        #expect(evidence.observation == nil)
        _ = try gesture(at: 3_000, listening: 3_100)
        evidence.beginInteraction(at: 4_000)
        let open = try #require(evidence.interaction)
        // A second gesture before the first one ends has no unambiguous end.
        evidence.beginInteraction(at: 4_100)
        #expect(evidence.interaction == nil)
        #expect(!evidence.listen(open, at: 4_200))
        evidence.close()
        #expect(evidence.intervals == [])
    }

    @Test("Only a window without an app listens, and only a window with one arms")
    func modes() throws {
        let window = try gesture(at: 0, listening: 100)
        #expect(evidence.observation == window)
        let other = ScreenVideoIdleEvidence()
        other.enable(applicationID: "com.example.app")
        other.beginInteraction(at: 0)
        let app = try #require(other.interaction)
        #expect(!other.listen(app, at: 100))
        #expect(other.observation == nil)
    }

    @Test("A start before the last confirmed span cannot reach back into it")
    func noOverlap() {
        var sections = ScreenVideoIdleSections()
        sections.beginInteraction(at: 0)
        sections.endInteraction(succeeded: true, listeningSince: 100)
        sections.beginInteraction(at: 5_000)
        sections.endInteraction(succeeded: true, listeningSince: 4_000)
        sections.beginInteraction(at: 6_000)
        sections.endInteraction(succeeded: true)
        #expect(sections.intervals == [100..<5_000])
    }

    private func gesture(at time: UInt64, listening start: UInt64) throws -> ScreenVideoIdleEvidence.Window {
        evidence.beginInteraction(at: time)
        let window = try #require(evidence.interaction)
        try #require(evidence.listen(window, at: start))
        return window
    }
}
