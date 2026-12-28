//! App readers have no speech synthesizer or system gesture interceptor. The same
//! session operations as on a device expose their text journal and focus.
use super::{Connection, Feature, Provider, unavailable};
use async_trait::async_trait;
use std::collections::VecDeque;
use std::time::{Duration, SystemTime};
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ScreenReaderKind, ScreenReaderState, ScreenReaderStateConnection};
use trail_tools::{
    ApplicationAnnouncement, ApplicationAnnouncementKind, ApplicationAnnouncementsProviderPayload, ScreenReaderCommand,
    ScreenReaderCommandDispatch, ScreenReaderCommandProviderPayload, ScreenReaderCursor, ScreenReaderCursorTarget,
    ScreenReaderSpeechChangeObserving, ScreenReaderSpeechMark, ScreenReaderSpeechProviderPayload,
    ScreenReaderToolProvider, ScreenReaderUtterance, ScreenReaderUtteranceOrigin, ToolSessionContext,
};

#[async_trait]
pub trait Reader: Send + Sync {
    async fn enabled(&self) -> TrailResult<bool>;
    async fn set_enabled(&self, enabled: bool) -> TrailResult<bool>;
    async fn cursor(&self) -> TrailResult<Option<ScreenReaderCursor>>;
    async fn move_focus(&self, _target: &ScreenReaderCursorTarget) -> TrailResult<ScreenReaderCommandProviderPayload> {
        Err(unavailable("screen_reader_cursor_move"))
    }
    async fn command(&self, action: ScreenReaderCommand) -> TrailResult<ScreenReaderCommandProviderPayload>;
    async fn speech(&self, since: Option<ScreenReaderSpeechMark>) -> TrailResult<ScreenReaderSpeechProviderPayload>;
    async fn announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload>;
}

fn state(enabled: bool) -> ScreenReaderState {
    let mut result = ScreenReaderState::new(enabled, ScreenReaderKind::Simulated);
    result.touch_reaches_reader = enabled.then_some(false);
    result
}

pub fn require_enabled(enabled: bool) -> TrailResult<()> {
    if enabled {
        return Ok(());
    }
    Err(TrailError::new(TrailErrorCode::ScreenReaderStateMismatch, "Turn on the simulated screen reader first.")
        .detail("expected", "on")
        .detail("actual", "off")
        .detail("reader", "simulated"))
}

impl Connection {
    fn reader(&self) -> TrailResult<&dyn Reader> {
        self.require_feature(Feature::Reader)?;
        self.control.reader().ok_or_else(|| unavailable("get_screen_reader"))
    }
}

#[async_trait]
impl ScreenReaderStateConnection for Connection {
    async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        Ok(Some(state(self.reader()?.enabled().await?)))
    }
}

#[async_trait]
impl ScreenReaderToolProvider for Provider {
    async fn screen_reader_state(&self, context: &ToolSessionContext) -> TrailResult<ScreenReaderState> {
        self.with(context, |c| async move { Ok(state(c.reader()?.enabled().await?)) }).await
    }

    async fn set_screen_reader_enabled(
        &self,
        enabled: bool,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderState> {
        self.with(context, |c| async move {
            let confirmed = c.reader()?.set_enabled(enabled).await?;
            c.events.reader.notify_all();
            Ok(state(confirmed))
        })
        .await
    }

    async fn perform_screen_reader_command(
        &self,
        command: ScreenReaderCommand,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.with(context, |c| async move {
            use ScreenReaderCommand::*;
            match command {
                First | Next | Previous | Last => (),
                Activate => c.require_feature(Feature::ReaderActivation)?,
                _ => return Err(unavailable("screen_reader_command")),
            }
            let result = c.reader()?.command(command).await?;
            if command == Activate {
                c.events.input();
            } else {
                c.events.reader.notify_all();
            }
            Ok(ScreenReaderCommandDispatch::sent(result))
        })
        .await
    }

    async fn move_screen_reader_cursor(
        &self,
        target: &ScreenReaderCursorTarget,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        let target = target.clone();
        self.with(context, |c| async move {
            c.require_feature(Feature::ReaderMove)?;
            let result = c.reader()?.move_focus(&target).await?;
            c.events.reader.notify_all();
            Ok(ScreenReaderCommandDispatch::sent(result))
        })
        .await
    }

    async fn screen_reader_cursor(&self, context: &ToolSessionContext) -> TrailResult<Option<ScreenReaderCursor>> {
        self.with(context, |c| async move { c.reader()?.cursor().await }).await
    }

    async fn screen_reader_speech(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechProviderPayload> {
        self.with(context, |c| async move { c.reader()?.speech(since).await }).await
    }

    async fn application_announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload> {
        self.with(context, |c| async move {
            c.require_feature(Feature::Announcements)?;
            c.reader()?.announcements(since).await
        })
        .await
    }
}

#[async_trait]
impl ScreenReaderSpeechChangeObserving for Provider {
    async fn screen_reader_speech_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.with(context, |c| async move {
            c.reader()?;
            Ok(c.events.reader.changes(None))
        })
        .await
    }
}

/// Keep one sequence across commands and app posts. Each observer reads from
/// its own mark. Equal phrases remain distinct, including two consecutive posts.
#[derive(Default)]
pub struct Transcript {
    entries: VecDeque<(ScreenReaderUtterance, Option<ApplicationAnnouncementKind>)>,
    last: u64,
}

impl Transcript {
    pub fn mark(&self) -> ScreenReaderSpeechMark {
        ScreenReaderSpeechMark::new(self.last)
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    pub fn record(&mut self, text: String, at: SystemTime, app_post: Option<ApplicationAnnouncementKind>) {
        if text.is_empty() {
            return;
        }
        self.last += 1;
        let mut phrase = ScreenReaderUtterance::new(text, at, self.mark());
        phrase.origin = Some(if app_post.is_some() {
            ScreenReaderUtteranceOrigin::Announcement
        } else {
            ScreenReaderUtteranceOrigin::Element
        });
        if self.entries.len() == 128 {
            self.entries.pop_front();
        }
        self.entries.push_back((phrase, app_post));
    }

    fn after(
        &self,
        since: Option<ScreenReaderSpeechMark>,
    ) -> impl Iterator<Item = &(ScreenReaderUtterance, Option<ApplicationAnnouncementKind>)> {
        let now = SystemTime::now();
        self.entries.iter().filter(move |(u, _)| {
            since.is_none_or(|s| u.mark > s)
                && now.duration_since(u.timestamp).is_ok_and(|age| age < Duration::from_secs(60))
        })
    }

    pub fn speech(&self, since: Option<ScreenReaderSpeechMark>) -> ScreenReaderSpeechProviderPayload {
        let utterances = self.after(since).map(|(u, _)| u.clone()).collect();
        ScreenReaderSpeechProviderPayload { utterances, next: self.mark() }
    }

    pub fn announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        app: &str,
    ) -> ApplicationAnnouncementsProviderPayload {
        let announcements = self
            .after(since)
            .filter_map(|(u, kind)| {
                Some(ApplicationAnnouncement {
                    text: u.text.clone(),
                    kind: (*kind)?,
                    priority: None,
                    application_id: Some(app.to_owned()),
                    timestamp: u.timestamp,
                    mark: u.mark,
                })
            })
            .collect();
        ApplicationAnnouncementsProviderPayload { announcements, next: self.mark() }
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn repeated_announcements_are_independent_of_cursor_reads_and_clearing_keeps_marks_monotonic() {
        let mut log = Transcript::default();
        let now = SystemTime::now();
        log.record("old".into(), now - Duration::from_secs(65), None);
        log.record("title".into(), now, None);
        let start = log.mark();
        for _ in 0..2 {
            log.record("posted".into(), now, Some(ApplicationAnnouncementKind::Announcement));
        }
        assert_eq!(log.speech(None).utterances.len(), 3);
        let a = log.announcements(Some(start), "com.example.app");
        assert_eq!(a.announcements.len(), 2);
        assert!(a.announcements[0].mark < a.announcements[1].mark);
        assert_eq!(log.announcements(None, "com.example.app"), a);
        assert!(log.speech(Some(a.next)).utterances.is_empty());
        log.clear();
        log.record("after".into(), now, None);
        assert_eq!(log.speech(Some(a.next)).utterances.len(), 1);
        assert!(log.announcements(None, "com.example.app").announcements.is_empty());
    }

    #[test]
    fn simulation_never_intercepts_touches() {
        assert_eq!(state(true).reader, ScreenReaderKind::Simulated);
        assert_eq!(state(true).touch_reaches_reader, Some(false));
        assert_eq!(state(false).touch_reaches_reader, None);
        assert!(require_enabled(false).is_err());
    }
}
