use std::path::PathBuf;

use tempfile::TempDir;
use trail_runtime::{
    DevicePhysicalOrientation, ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenVideoEvent, ScreenVideoEventKind,
};

use crate::VideoTimelineReading;

fn write(events: &[(u64, DevicePhysicalOrientation, i64)]) -> (TempDir, PathBuf) {
    let text: String = events
        .iter()
        .map(|&(t, held, upright)| {
            let geometry = ScreenGeometry::new(
                ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap(),
                Some(ScreenPixelSize::new(1206, 2622).unwrap()),
                3.0,
                Some(held),
                None,
                None,
            )
            .unwrap();
            let mut event = ScreenVideoEvent::new(t, ScreenVideoEventKind::Geometry);
            event.geometry = Some(geometry);
            event.upright_quarter_turns = Some(upright);
            serde_json::to_string(&event).unwrap() + "\n"
        })
        .collect();
    let folder = tempfile::tempdir().unwrap();
    let file = folder.path().join("timeline.jsonl");
    std::fs::write(&file, text).unwrap();
    (folder, file)
}

fn turns(reading: &VideoTimelineReading) -> Vec<i64> {
    reading.turns.iter().map(|turn| turn.quarter_turns).collect()
}

#[test]
fn a_physical_iphone_turns_by_the_held_orientation_and_lying_flat_keeps_the_turn_in_force() {
    use DevicePhysicalOrientation::{FaceUp, LandscapeLeft, LandscapeRight, Portrait, PortraitUpsideDown};
    let (_folder, file) = write(&[
        (0, Portrait, 0),
        (100, LandscapeRight, 0),
        (200, FaceUp, 0),
        (300, LandscapeLeft, 0),
        (400, PortraitUpsideDown, 0),
    ]);

    let reading = VideoTimelineReading::read(&file, true);

    assert_eq!(turns(&reading), [0, 1, 3, 2]);
    assert_eq!([50, 150, 250, 350, 450].map(|t| reading.quarter_turns(t)), [0, 1, 1, 3, 2]);
}

#[test]
fn without_held_orientation_rotation_the_recorders_upright_turns_win() {
    use DevicePhysicalOrientation::{LandscapeRight, Portrait};
    let (_folder, file) = write(&[(0, LandscapeRight, 0), (100, Portrait, 3), (200, Portrait, -1)]);

    let reading = VideoTimelineReading::read(&file, false);

    assert_eq!(turns(&reading), [0, 3, 3]);
}
