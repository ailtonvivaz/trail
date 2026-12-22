use serde::{Deserialize, Serialize};

use super::{ElementStateBrief, ScreenBrief};
use crate::basics::{PerceptionFormat, ScrollDirection, ScrollOutcome, ScrollResult};

/// What a scroll did, without the container id: how many swipes, which way, and whether the content
/// ended. Also `ActionBrief::scrolled`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ScrollMovement {
    pub swipes: i64,
    pub direction: ScrollDirection,
    #[serde(rename = "reachedEnd")]
    pub reached_end: bool,
}

impl From<&ScrollOutcome> for ScrollMovement {
    fn from(outcome: &ScrollOutcome) -> Self {
        Self {
            swipes: outcome.swipes,
            direction: outcome.direction,
            reached_end: outcome.reached_end,
        }
    }
}

/// The brief form of a scroll: the movement and the screen in lines, flat in one object. `element`
/// only when the scroll had a target.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScrollBrief {
    pub swipes: i64,
    pub direction: ScrollDirection,
    #[serde(rename = "reachedEnd")]
    pub reached_end: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementStateBrief>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenBrief>,
}

impl ScrollBrief {
    pub fn new(result: &ScrollResult, format: PerceptionFormat) -> Self {
        Self {
            swipes: result.scroll.swipes,
            direction: result.scroll.direction,
            reached_end: result.scroll.reached_end,
            element: result.element.as_ref().map(ElementStateBrief::from),
            screen: result
                .terminal_snapshot
                .as_ref()
                .map(|snapshot| ScreenBrief::new(snapshot, format)),
        }
    }

    pub fn movement(&self) -> ScrollMovement {
        ScrollMovement {
            swipes: self.swipes,
            direction: self.direction,
            reached_end: self.reached_end,
        }
    }
}
