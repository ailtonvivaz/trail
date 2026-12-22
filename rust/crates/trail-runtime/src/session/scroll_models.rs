//! One scroll: its request and what it did.

use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode};

pub use trail_api::ScrollDirection;

use crate::input::{ElementQuery, ScreenReaderExpectation, ScreenReaderState};
use crate::perception::{PerceptionRequest, PerceptionSnapshot};
use crate::synchronization::{
    ElementWaitCondition, ElementWaitOutcome, ElementWaitUntil, synchronization_limits,
};

/// The direction rules. `down` reveals what is below, so the finger moves up. `auto` picks it from
/// where the target is, or `down` and back.
pub trait ScrollDirectionExt: Sized {
    /// The opposite way along the same axis. `auto` has none.
    fn reversed(self) -> Self;
    /// Whether this direction moves toward the end of the content (`ACTION_SCROLL_FORWARD`).
    fn is_forward(self) -> bool;
}

impl ScrollDirectionExt for ScrollDirection {
    fn reversed(self) -> Self {
        match self {
            Self::Auto => Self::Auto,
            Self::Up => Self::Down,
            Self::Down => Self::Up,
            Self::Left => Self::Right,
            Self::Right => Self::Left,
        }
    }

    fn is_forward(self) -> bool {
        matches!(self, Self::Down | Self::Right)
    }
}

/// One scroll: until an element qualifies, or one page when there is no target. CLI, MCP and
/// Desktop share this request.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct ScrollRequest {
    /// Omit to scroll the selected app in focus or the focused app when unselected.
    pub application_id: Option<String>,
    /// The element to bring in, with the element wait's own query and condition. `None` scrolls one
    /// page.
    pub until: Option<ElementWaitCondition>,
    pub direction: ScrollDirection,
    /// The container to scroll, by the same query rules. `None` = the target's scrollable
    /// ancestor, else the largest scrollable on screen.
    pub within: Option<ElementQuery>,
    pub max_swipes: u32,
    pub timeout_milliseconds: u64,
    /// The reader state this scroll needs; checked before the first read.
    pub expect_screen_reader: Option<ScreenReaderExpectation>,
}

impl ScrollRequest {
    pub const DEFAULT_MAX_SWIPES: u32 = 10;
    pub const MAXIMUM_SWIPES: u32 = 50;
    pub const DEFAULT_TIMEOUT_MILLISECONDS: u64 = 30_000;

    #[allow(clippy::too_many_arguments)]
    pub fn new(
        application_id: Option<String>,
        until: Option<ElementWaitCondition>,
        direction: ScrollDirection,
        within: Option<ElementQuery>,
        max_swipes: u32,
        timeout_milliseconds: u64,
        expect_screen_reader: Option<ScreenReaderExpectation>,
    ) -> Result<Self, TrailError> {
        let invalid = |message: String| {
            Err(TrailError::new(TrailErrorCode::InvalidArgument, message))
        };
        if let Some(application_id) = &application_id {
            PerceptionRequest::new(application_id.as_str())?;
        }
        if until
            .as_ref()
            .is_some_and(|u| u.until == ElementWaitUntil::Disappears)
        {
            return invalid(
                "A scroll brings an element in: use appears, actionable or hasText (wait for \
                 disappears instead)."
                    .to_owned(),
            );
        }
        if !(1..=Self::MAXIMUM_SWIPES).contains(&max_swipes) {
            return invalid(format!("maxSwipes must be in 1...{}.", Self::MAXIMUM_SWIPES));
        }
        let ceiling = synchronization_limits::MAXIMUM_TIMEOUT_MILLISECONDS;
        if timeout_milliseconds == 0 || timeout_milliseconds > ceiling {
            return invalid(format!(
                "The scroll timeout must be in 1...{ceiling} milliseconds."
            ));
        }
        Ok(Self {
            application_id,
            until,
            direction,
            within,
            max_swipes,
            timeout_milliseconds,
            expect_screen_reader,
        })
    }

    pub fn timeout_nanoseconds(&self) -> u64 {
        self.timeout_milliseconds * 1_000_000
    }
}

/// What a scroll did: the part of the receipt the input tools' `scrollIntoView` also carries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScrollOutcome {
    pub swipes: u32,
    /// The direction of the last swipe, or the one chosen when none was needed.
    pub direction: ScrollDirection,
    /// The scrolled container in the last snapshot; `None` when no swipe was needed and none was
    /// looked for.
    pub container_id: Option<String>,
    /// The container could not move further in `direction` when the scroll ended.
    pub reached_end: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ScrollResult {
    pub application_id: String,
    pub outcome: ScrollOutcome,
    /// The target as the last read saw it (`until` only).
    pub element: Option<ElementWaitOutcome>,
    /// The last Perception read.
    pub terminal_snapshot: Option<Arc<PerceptionSnapshot>>,
    /// The device's reader when the scroll ran. Absent on a device without a reader.
    pub screen_reader: Option<ScreenReaderState>,
}
