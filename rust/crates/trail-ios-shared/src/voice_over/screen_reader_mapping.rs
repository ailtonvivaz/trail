//! What the journal keeps, in the screen reader contract: one mapping for the physical iPhone and
//! the iOS Simulator.

use trail_tools::{
    ApplicationAnnouncement, ApplicationAnnouncementKind, ScreenReaderSpeechMark, ScreenReaderUtterance,
    ScreenReaderUtteranceOrigin,
};

use super::{VoiceOverAnnouncement, VoiceOverOrigin, VoiceOverPhrase};

impl VoiceOverPhrase {
    /// One utterance of the reader is several phrases that share its request number, so `group` is
    /// `r<request>`.
    pub fn screen_reader_utterance(&self) -> ScreenReaderUtterance {
        let mut utterance =
            ScreenReaderUtterance::new(self.text.clone(), self.time, ScreenReaderSpeechMark::new(self.mark));
        utterance.group = Some(format!("r{}", self.request));
        utterance.interrupted = self.interrupted;
        utterance.origin = Some(self.origin.screen_reader_origin());
        utterance.started_at = self.started_at;
        utterance.ended_at = self.ended_at;
        utterance
    }
}

impl VoiceOverOrigin {
    pub fn screen_reader_origin(self) -> ScreenReaderUtteranceOrigin {
        match self {
            Self::Element => ScreenReaderUtteranceOrigin::Element,
            Self::Announcement => ScreenReaderUtteranceOrigin::Announcement,
            Self::System => ScreenReaderUtteranceOrigin::System,
        }
    }
}

impl VoiceOverAnnouncement {
    /// The log names the posting process by pid (and, on a device, a name), not by bundle id: no
    /// application id.
    pub fn application_announcement(&self) -> ApplicationAnnouncement {
        ApplicationAnnouncement {
            text: self.text.clone(),
            kind: ApplicationAnnouncementKind::Announcement,
            priority: None,
            application_id: None,
            timestamp: self.time,
            mark: ScreenReaderSpeechMark::new(self.mark),
        }
    }
}
