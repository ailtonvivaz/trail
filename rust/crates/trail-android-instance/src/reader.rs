//! The engine's text reader owns Android's traversal, focus and ACTION_CLICK.
//! Its indices are local to one traversal and are never used as Trail element IDs.
use super::{Channel, Control, surface::Display};
use async_trait::async_trait;
use std::time::SystemTime;
use trail_base::{TrailError, TrailResult};
use trail_instance::{
    invalid_reply,
    reader::{Reader, Transcript, require_enabled},
    unavailable, uncertain,
};
use trail_tools::{
    ApplicationAnnouncementKind as Post, ApplicationAnnouncementsProviderPayload, NormalizedRect,
    ScreenReaderCommand as Command, ScreenReaderCommandEffect as Effect, ScreenReaderCommandPath as Path,
    ScreenReaderCommandProviderPayload as Receipt, ScreenReaderCursor as Cursor, ScreenReaderSpeechMark,
    ScreenReaderSpeechProviderPayload,
};

#[derive(Default)]
pub(super) struct State {
    enabled: Option<bool>,
    history: Transcript,
    sequence: u64,
}

fn malformed() -> TrailError {
    invalid_reply("android_reader")
}

fn status(message: &str) -> TrailResult<bool> {
    match message.split_ascii_whitespace().take(2).collect::<Vec<_>>().as_slice() {
        ["on", "touchExploration=true"] => Ok(true),
        ["off", "touchExploration=false"] => Ok(false),
        _ => Err(malformed()),
    }
}

// Node strings have four escapes. A label can contain a literal log separator,
// another event header or a tab, so splitting on a semicolon is not sufficient.
fn quoted(source: &str) -> TrailResult<(String, &str)> {
    let mut chars = source.strip_prefix('"').ok_or_else(malformed)?.chars();
    let mut value = String::new();
    while let Some(ch) = chars.next() {
        match ch {
            '"' => return Ok((value, chars.as_str())),
            '\\' => value.push(match chars.next() {
                Some('r') => '\r',
                Some('n') => '\n',
                Some(c @ ('\\' | '"')) => c,
                _ => return Err(malformed()),
            }),
            other => value.push(other),
        }
        if value.len() > 64 * 1024 {
            return Err(malformed());
        }
    }
    Err(malformed())
}

fn focus(source: &str, display: &Display, app: &str) -> TrailResult<Option<Cursor>> {
    if source == "no focus" {
        return Ok(None);
    }
    let (index, tail) = source.strip_prefix('#').and_then(|s| s.split_once(" [")).ok_or_else(malformed)?;
    let _: u32 = index.parse().map_err(|_| malformed())?;
    let (bounds, phrase) = tail.split_once("] ").ok_or_else(malformed)?;
    let mut fields = bounds.split(',');
    let mut value = |n: u32| {
        let v = fields.next()?.parse::<i32>().ok()?;
        Some((f64::from(v) / f64::from(n)).clamp(0., 1.))
    };
    let (l, t, r, b) = (
        value(display.width).ok_or_else(malformed)?,
        value(display.height).ok_or_else(malformed)?,
        value(display.width).ok_or_else(malformed)?,
        value(display.height).ok_or_else(malformed)?,
    );
    let (label, rest) = quoted(phrase)?;
    if !rest.is_empty() || fields.next().is_some() {
        return Err(malformed());
    }
    let frame = if r > l && b > t { Some(NormalizedRect::new(l, t, r - l, b - t)?) } else { None };
    Ok(Some(Cursor { element_id: None, frame, label: Some(label), application_id: Some(app.to_owned()), rotor: None }))
}

async fn cursor(channel: &mut Channel, app: &str) -> TrailResult<Option<Cursor>> {
    let Some(value) = channel.reader_step("screenreader focus").await? else { return Ok(None) };
    focus(&value, &channel.screen().await?.1, app)
}

impl State {
    async fn active(&mut self, channel: &mut Channel) -> TrailResult<bool> {
        if let Some(on) = self.enabled {
            return Ok(on);
        }
        let on = status(&channel.command("screenreader status").await?)?;
        self.enabled = Some(on);
        Ok(on)
    }

    fn append(&mut self, mut source: &str) -> TrailResult<()> {
        if source == "empty" {
            return Ok(());
        }
        let mut previous = 0u64;
        let now = SystemTime::now();
        loop {
            let (seq, tail) = source.strip_prefix('#').and_then(|s| s.split_once(' ')).ok_or_else(malformed)?;
            let seq = seq.parse::<u64>().map_err(|_| malformed())?;
            if seq <= previous {
                return Err(malformed());
            }
            previous = seq;
            let (kind, phrase) = tail.split_once(' ').ok_or_else(malformed)?;
            let (text, rest) = quoted(phrase)?;
            if seq > self.sequence {
                let post = match kind {
                    "focus" | "activate" | "on" | "off" => None,
                    "announcement" | "toast" => Some(Post::Announcement),
                    "window" => Some(Post::ScreenChanged),
                    "live" => Some(Post::LiveRegion),
                    _ => return Err(malformed()),
                };
                if !matches!(kind, "on" | "off") {
                    self.history.record(text, now, post);
                }
                self.sequence = seq;
            }
            if rest.is_empty() {
                break;
            }
            source = rest.strip_prefix(" ; ").ok_or_else(malformed)?;
            if source.is_empty() {
                return Err(malformed());
            }
        }
        Ok(())
    }

    async fn read(&mut self, channel: &mut Channel) -> TrailResult<()> {
        if self.active(channel).await? {
            self.append(&channel.command("screenreader log 128").await?)?;
        }
        Ok(())
    }
}

#[async_trait]
impl Reader for Control {
    async fn enabled(&self) -> TrailResult<bool> {
        let mut state = self.reader.lock().await;
        if let Some(on) = state.enabled {
            return Ok(on);
        }
        self.exchange(async |channel| state.active(channel).await).await
    }

    async fn set_enabled(&self, enabled: bool) -> TrailResult<bool> {
        let mut state = self.reader.lock().await;
        self.exchange(async |channel| {
            state.enabled = None;
            let on = status(&channel.command(if enabled { "screenreader on" } else { "screenreader off" }).await?)?;
            channel.invalidate_screen();
            if !on {
                state.history.clear();
            }
            state.enabled = Some(on);
            Ok(on)
        })
        .await
    }

    async fn cursor(&self) -> TrailResult<Option<Cursor>> {
        let mut state = self.reader.lock().await;
        self.exchange(async |channel| {
            if !state.active(channel).await? {
                return Ok(None);
            }
            cursor(channel, &self.app).await
        })
        .await
    }

    async fn command(&self, action: Command) -> TrailResult<Receipt> {
        let cmd = match action {
            Command::Next => "screenreader next",
            Command::Previous => "screenreader previous",
            Command::Last => "screenreader last",
            Command::First => "screenreader first",
            Command::Activate => "screenreader activate",
            _ => return Err(unavailable("screen_reader_command")),
        };
        let mut state = self.reader.lock().await;
        self.exchange(async |channel| {
            require_enabled(state.active(channel).await?)?;
            let before = cursor(channel, &self.app).await?;
            state.read(channel).await?;
            let since = state.history.mark();
            let next = match channel.reader_step(cmd).await? {
                None => before.clone(),
                Some(value) if action == Command::Activate => {
                    if !value.starts_with("ok: ") {
                        return Err(uncertain());
                    }
                    channel.invalidate_screen();
                    cursor(channel, &self.app).await?
                }
                Some(value) => focus(&value, &channel.screen().await?.1, &self.app)?,
            };
            state.read(channel).await?;
            let utterances = state.history.speech(Some(since)).utterances;
            let effect = Some(Effect::observed(before != next, false, !utterances.is_empty()));
            let path = if action == Command::Activate { Path::AccessibilityAction } else { Path::ReaderCommand };
            Ok(Receipt { path, cursor: next, utterances, effect })
        })
        .await
    }

    async fn speech(&self, since: Option<ScreenReaderSpeechMark>) -> TrailResult<ScreenReaderSpeechProviderPayload> {
        let mut state = self.reader.lock().await;
        self.exchange(async |channel| {
            state.read(channel).await?;
            Ok(state.history.speech(since))
        })
        .await
    }

    async fn announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload> {
        let mut state = self.reader.lock().await;
        self.exchange(async |channel| {
            state.read(channel).await?;
            Ok(state.history.announcements(since, &self.app))
        })
        .await
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn transcript_is_ordered_and_escaped_app_text_cannot_inject_a_post() {
        let mut state = State::default();
        let line = r#"#3 on "screen reader on" ; #4 focus "hello ; #5 live \"injected\"" ; #5 live "next\nline""#;
        state.append(line).unwrap();
        state.append(line).unwrap();
        let speech = state.history.speech(None);
        assert_eq!(speech.utterances.len(), 2);
        assert_eq!(speech.utterances[0].text, "hello ; #5 live \"injected\"");
        let posts = state.history.announcements(None, "com.example.app");
        assert_eq!(posts.announcements.len(), 1);
        assert_eq!(posts.announcements[0].text, "next\nline");
        assert_eq!(posts.announcements[0].kind, Post::LiveRegion);
        assert!(state.append("#6 focus \"no end").is_err());
        assert!(state.append(r#"#4 focus "test" ; #1 live "test""#).is_err());
    }

    #[test]
    fn focus_uses_the_current_pixels_and_never_claims_a_tree_id() {
        let (_, display) =
            crate::surface::display(r#"{"rev":2,"display":{"width":400,"height":800,"density":2.0}}"#).unwrap();
        let cur = focus(r#"#5 [-12,40,200,80] "Button""#, &display, "com.example.app").unwrap().unwrap();
        assert!(cur.element_id.is_none());
        assert_eq!(cur.frame.unwrap(), NormalizedRect::new(0., 0.05, 0.5, 0.05).unwrap());
        assert!(focus("no focus", &display, "com.example.app").unwrap().is_none());
        assert!(focus(r#"#0 [1,2,3] "bad""#, &display, "com.example.app").is_err());
        assert!(status("on touchExploration=false").is_err());
    }
}
