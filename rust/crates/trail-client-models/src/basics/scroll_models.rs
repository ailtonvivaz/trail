//! Scrolling until an element is in reach.

use serde::{Deserialize, Serialize};

use super::{
    ElementQuery, ElementWaitCondition, ElementWaitOutcome, ElementWaitUntil, PerceptionSnapshot, ResponseMetadata,
    ScreenReaderExpectation, ScreenReaderState, SynchronizationLimits, TrailClientError, TrailClientErrorCode,
    TrailErrorDetail,
};

/// A full-page PNG always goes back to the caller, never into the gallery.
#[derive(Debug, Clone)]
pub struct FullPageScreenshot {
    pub png: Vec<u8>,
    pub pages: u32,
    pub stop: String,
    pub viewport_height: u32,
    pub fixed_top_height: Option<u32>,
    pub fixed_bottom_height: Option<u32>,
}

impl FullPageScreenshot {
    pub fn details(&self, device_id: &str) -> serde_json::Value {
        let mut details = serde_json::json!({
            "deviceId": device_id, "pages": self.pages, "stop": self.stop,
            "reachedEnd": self.stop == "end", "viewportHeight": self.viewport_height
        });
        if let Some(height) = self.fixed_top_height {
            details["fixedTopHeight"] = height.into();
        }
        if let Some(height) = self.fixed_bottom_height {
            details["fixedBottomHeight"] = height.into();
        }
        details
    }

    pub fn summary(&self) -> String {
        let stop = match self.stop.as_str() {
            "end" => "reached the end",
            "maxPages" => "stopped at the page limit",
            "timeout" => "stopped at the time limit",
            _ => "stopped at the image size limit",
        };
        let unit = if self.pages == 1 { "page" } else { "pages" };
        format!("Captured {} {unit} and {stop}.", self.pages)
    }
}

crate::wire_enum! {
    /// Where the content advances: `down` reveals what is below, so the finger moves up. `auto`
    /// follows the target, or goes `down` and turns back once at the end.
    ScrollDirection {
        Auto => "auto",
        Up => "up",
        Down => "down",
        Left => "left",
        Right => "right",
    }
}

/// What a scroll did. The same value is `ActionReceipt::scroll` after `scroll_into_view`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ScrollOutcome {
    pub swipes: i64,
    /// The direction of the last swipe, or the one chosen when none was needed.
    pub direction: ScrollDirection,
    /// The scrolled container in the last snapshot.
    #[serde(rename = "containerId", skip_serializing_if = "Option::is_none")]
    pub container_id: Option<String>,
    /// The container could not move further in `direction` when the scroll ended.
    #[serde(rename = "reachedEnd")]
    pub reached_end: bool,
}

/// Limits of one scroll, the runtime's own.
pub struct ScrollLimits;

impl ScrollLimits {
    pub const DEFAULT_MAX_SWIPES: i64 = 10;
    pub const MAXIMUM_SWIPES: i64 = 50;
    pub const DEFAULT_TIMEOUT_MILLISECONDS: u64 = 30_000;
}

/// `POST /v0/scrolls`: until an element qualifies, or one page without `until`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct ScrollRequest {
    /// The scrolled application; absent = the Session's selected one.
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// The element to bring in (`appears`, `actionable` or `hasText`); absent scrolls one page.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub until: Option<ElementWaitCondition>,
    pub direction: ScrollDirection,
    /// The container to scroll; absent = the target's scrollable ancestor, else the largest one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub within: Option<ElementQuery>,
    pub max_swipes: i64,
    pub timeout_milliseconds: u64,
    /// The reader state the scroll needs; a different one fails before it runs.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expect_screen_reader: Option<ScreenReaderExpectation>,
}

/// What a [`ScrollRequest`] is built from, holding the default limits until changed.
#[derive(Debug, Clone)]
pub struct ScrollOptions {
    pub application_id: Option<String>,
    pub until: Option<ElementWaitCondition>,
    pub direction: ScrollDirection,
    pub within: Option<ElementQuery>,
    pub max_swipes: i64,
    pub timeout_milliseconds: u64,
    pub expect_screen_reader: Option<ScreenReaderExpectation>,
}

impl Default for ScrollOptions {
    fn default() -> Self {
        Self {
            application_id: None,
            until: None,
            direction: ScrollDirection::Auto,
            within: None,
            max_swipes: ScrollLimits::DEFAULT_MAX_SWIPES,
            timeout_milliseconds: ScrollLimits::DEFAULT_TIMEOUT_MILLISECONDS,
            expect_screen_reader: None,
        }
    }
}

impl ScrollRequest {
    /// Each page after the first corresponds to one measured scroll.
    pub fn for_full_page(
        application_id: Option<String>,
        within: Option<ElementQuery>,
        max_pages: Option<i64>,
        timeout_ms: Option<i64>,
    ) -> Result<Self, TrailClientError> {
        let mut options = ScrollOptions { application_id, within, ..Default::default() };
        if let Some(pages) = max_pages {
            options.max_swipes = pages;
        }
        if let Some(ms) = timeout_ms {
            options.timeout_milliseconds = u64::try_from(ms).unwrap_or(0);
        }
        if !(1..=ScrollLimits::MAXIMUM_SWIPES).contains(&options.max_swipes) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                format!("maxPages must be in 1...{}.", ScrollLimits::MAXIMUM_SWIPES),
            )
            .with_details(vec![TrailErrorDetail::new("field", "maxPages")]));
        }
        Self::new(options)
    }

    pub fn new(options: ScrollOptions) -> Result<Self, TrailClientError> {
        let invalid = |message: String| TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
        if options.until.as_ref().map(|condition| condition.until) == Some(ElementWaitUntil::Disappears) {
            return Err(invalid(
                "A scroll brings an element in: use appears, actionable or hasText (wait for disappears instead)."
                    .to_owned(),
            ));
        }
        if !(1..=ScrollLimits::MAXIMUM_SWIPES).contains(&options.max_swipes) {
            return Err(invalid(format!("maxSwipes must be in 1...{}.", ScrollLimits::MAXIMUM_SWIPES))
                .with_details(vec![TrailErrorDetail::new("field", "maxSwipes")]));
        }
        if !(1..=SynchronizationLimits::MAXIMUM_TIMEOUT_MILLISECONDS).contains(&options.timeout_milliseconds) {
            return Err(invalid(format!(
                "The scroll timeout must be in 1...{} milliseconds.",
                SynchronizationLimits::MAXIMUM_TIMEOUT_MILLISECONDS
            ))
            .with_details(vec![TrailErrorDetail::new("field", "timeoutMs")]));
        }
        Ok(Self {
            application_id: options.application_id,
            until: options.until,
            direction: options.direction,
            within: options.within,
            max_swipes: options.max_swipes,
            timeout_milliseconds: options.timeout_milliseconds,
            expect_screen_reader: options.expect_screen_reader,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScrollResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub scroll: ScrollOutcome,
    /// The target as the last read saw it (`until` only).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementWaitOutcome>,
    /// The last Perception read (the agent's compact projection for MCP).
    #[serde(rename = "terminalSnapshot", skip_serializing_if = "Option::is_none")]
    pub terminal_snapshot: Option<PerceptionSnapshot>,
    /// The device's screen reader when the scroll ran.
    #[serde(rename = "screenReader", skip_serializing_if = "Option::is_none")]
    pub screen_reader: Option<ScreenReaderState>,
    pub metadata: ResponseMetadata,
}
