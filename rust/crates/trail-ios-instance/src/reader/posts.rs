use super::{Inner, State};
use serde::Deserialize;
use serde_json::json;
use std::time::{Duration, SystemTime};
use trail_base::TrailResult;
use trail_instance::invalid_reply;
use trail_tools::ApplicationAnnouncementKind;

#[derive(Deserialize)]
struct Page {
    partial: bool,
    entries: Vec<Entry>,
    next: u64,
    more: bool,
}

#[derive(Deserialize)]
struct Entry {
    id: u64,
    elapsed_ms: u64,
    text: String,
}

impl State {
    fn append(&mut self, page: Page, now: SystemTime) -> TrailResult<bool> {
        let bad = || invalid_reply("instance_announcements");
        if !page.partial || page.entries.len() > 16 || (page.more && page.entries.is_empty()) {
            return Err(bad());
        }
        let mut last = self.posts;
        for post in &page.entries {
            if post.id <= last || post.text.is_empty() || post.text.len() > 512 {
                return Err(bad());
            }
            last = post.id;
        }
        if last != page.next {
            return Err(bad());
        }
        // Time is relative to the start of announcement collection. Preserve
        // spacing between posts when no process wall time was supplied.
        let newest = page.entries.last().map_or(0, |entry| entry.elapsed_ms);
        for post in page.entries {
            let age = Duration::from_millis(newest.saturating_sub(post.elapsed_ms));
            let at = now.checked_sub(age).ok_or_else(bad)?;
            self.history.record(post.text, at, Some(ApplicationAnnouncementKind::Announcement));
        }
        self.posts = last;
        Ok(page.more)
    }

    pub(super) async fn read_posts(&mut self, inner: &Inner) -> TrailResult<()> {
        // Four full pages cover the complete ring. Let a busy app yield to the next reader.
        for _ in 0..4 {
            let reply = inner.exchange("announcements", "", json!({"after":self.posts,"limit":16})).await?;
            let page = serde_json::from_value(reply.value).map_err(|_| invalid_reply("instance_announcements"))?;
            if !self.append(page, SystemTime::now())? {
                break;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn a_duplicate_or_nonadvancing_page_cannot_publish_twice() {
        let mut state = State::default();
        let now = SystemTime::now();
        let page = || Page {
            partial: true,
            entries: vec![Entry { id: 3, elapsed_ms: 5, text: "updated".into() }],
            next: 3,
            more: false,
        };
        assert!(!state.append(page(), now).unwrap());
        assert!(state.append(page(), now).is_err());
        assert!(state.append(Page { entries: vec![], next: 3, more: true, partial: true }, now).is_err());
        assert_eq!(state.history.announcements(None, "com.example.app").announcements.len(), 1);
    }
}
