//! A video's timeline as the unframed export reads it: the turn that brings the lit panel
//! upright, over time, and whether the device folds.

use std::path::Path;

use trail_logging::LogValue;
use trail_runtime::{DevicePhysicalOrientation, ScreenVideoEvent, ScreenVideoEventKind};

use crate::LOG;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoTurn {
    pub t: u64,
    pub quarter_turns: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VideoTimelineReading {
    pub turns: Vec<VideoTurn>,
    pub foldable: bool,
}

impl VideoTimelineReading {
    pub fn read(file: &Path, rotate_by_held_orientation: bool) -> Self {
        let text = match std::fs::read_to_string(file) {
            Ok(text) => text,
            Err(error) => {
                LOG.debug(
                    "Video timeline unreadable; exporting without turns",
                    &[("error.type", LogValue::error(&error))],
                );
                return Self::default();
            }
        };
        let mut reading = Self::default();
        for line in text.lines() {
            // A line cut by a crash is the only one that can fail; the rest still count.
            let Ok(event) = serde_json::from_str::<ScreenVideoEvent>(line) else { continue };
            if event.kind != ScreenVideoEventKind::Geometry {
                continue;
            }
            let geometry = event.geometry.as_ref();
            if geometry.and_then(|geometry| geometry.display.as_ref()).is_some_and(|display| display.is_foldable()) {
                reading.foldable = true;
            }
            let held = geometry.and_then(|geometry| geometry.device_physical_orientation);
            if rotate_by_held_orientation && let Some(held) = held {
                // A physical iPhone records its native portrait panel: the held orientation is
                // what stands the picture upright. Lying flat (or unknown) keeps the turn in force.
                if let Some(quarter_turns) = held_quarter_turns(held) {
                    reading.turns.push(VideoTurn { t: event.t, quarter_turns });
                }
            } else if let Some(turns) = event.upright_quarter_turns {
                reading.turns.push(VideoTurn { t: event.t, quarter_turns: turns.rem_euclid(4) });
            }
        }
        reading.turns.sort_by_key(|turn| turn.t);
        reading
    }

    /// The turn in force at `t` (none before the first geometry).
    pub fn quarter_turns(&self, t: u64) -> i64 {
        self.turns.iter().rev().find(|turn| turn.t <= t).map_or(0, |turn| turn.quarter_turns)
    }
}

fn held_quarter_turns(orientation: DevicePhysicalOrientation) -> Option<i64> {
    match orientation {
        DevicePhysicalOrientation::Portrait => Some(0),
        DevicePhysicalOrientation::LandscapeRight => Some(1),
        DevicePhysicalOrientation::PortraitUpsideDown => Some(2),
        DevicePhysicalOrientation::LandscapeLeft => Some(3),
        DevicePhysicalOrientation::FaceUp
        | DevicePhysicalOrientation::FaceDown
        | DevicePhysicalOrientation::Unknown => None,
    }
}
