use super::ElementSignature;

/// How long the same screen has been seen over the app.
///
/// For a target the accessibility hit-test does not find, iOS answers a launch screen and a
/// full-screen view that lets every touch through with the same plain view. What is leaving leaves
/// soon; what stays is decoration. So a cover holds the touch only while it is young, and one that
/// stayed longer never holds a later touch either.
#[derive(Debug, Default)]
pub struct ScreenCoverAge {
    seen: Option<(ElementSignature, u64)>,
}

impl ScreenCoverAge {
    /// The launch screen of the sample app was seen over its content for up to 3.2 s.
    pub const CEILING_NANOSECONDS: u64 = 5_000_000_000;

    /// What a step keeps of its time for the tap and the screen to settle after it: about a second
    /// together on the sample apps.
    pub const RESERVE_NANOSECONDS: u64 = 1_000_000_000;

    /// Whether `cover`, what is over the app at `now`, still holds the touch of a step that ends at
    /// `deadline`. Another cover starts over.
    pub fn holds(&mut self, cover: &ElementSignature, now: u64, deadline: Option<u64>) -> bool {
        let since = match &self.seen {
            Some((seen, since)) if seen == cover => *since,
            _ => {
                self.seen = Some((cover.clone(), now));
                now
            }
        };
        now.saturating_sub(since) < Self::CEILING_NANOSECONDS
            && deadline.is_none_or(|deadline| now.saturating_add(Self::RESERVE_NANOSECONDS) < deadline)
    }

    /// Nothing is over the app, or the app starts again: the next cover is a new one.
    pub fn clear(&mut self) {
        self.seen = None;
    }
}
