import TrailTools

/// What the journal keeps, in the screen reader contract: one mapping for the physical iPhone and the iOS Simulator.
extension VoiceOverPhrase {
    /// One utterance of the reader is several phrases that share its request number, so `group` is `r<request>`.
    public var screenReaderUtterance: ScreenReaderUtterance {
        ScreenReaderUtterance(
            text: text,
            timestamp: time,
            mark: ScreenReaderSpeechMark(mark),
            group: "r\(request)",
            interrupted: interrupted,
            origin: origin.screenReaderOrigin,
            startedAt: startedAt,
            endedAt: endedAt
        )
    }
}

extension VoiceOverOrigin {
    public var screenReaderOrigin: ScreenReaderUtteranceOrigin {
        switch self {
        case .element: .element
        case .announcement: .announcement
        case .system: .system
        }
    }
}

extension VoiceOverAnnouncement {
    /// The log names the posting process by pid (and, on a device, a name), not by bundle id: no application id.
    public var applicationAnnouncement: ApplicationAnnouncement {
        ApplicationAnnouncement(
            text: text,
            kind: .announcement,
            priority: nil,
            applicationID: nil,
            timestamp: time,
            mark: ScreenReaderSpeechMark(mark)
        )
    }
}
