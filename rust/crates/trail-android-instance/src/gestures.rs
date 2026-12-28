//! The authenticated headless channel accepts one checked command per line. All command
//! names, key names and modifiers are fixed here. Positions always use the current display.
use std::collections::HashSet;
use std::fmt::Write;
use std::sync::Arc;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use trail_base::{SharedClock, TrailResult, monotonic_deadline};
use trail_instance::{Axis, Feature, Gesture, Surface, disconnected, unavailable, uncertain};
use trail_logging::LogValue;
use trail_runtime::{InputKey, InputKeyModifier, InputKeyModifierExt, MultiTouchPlan, NormalizedPoint};

use crate::{
    Channel, Control, LOG,
    surface::{self, Display},
};

pub(super) fn features() -> Vec<Feature> {
    use Feature::*;
    vec![
        DoubleTap, Hold, Swipe, Drag, MultiTouch, Key, AppButtons, Edit, Replace, Back, Home, Activate, Relaunch, Link,
        Rotate, Shake,
    ]
}

pub(super) fn button_command(button: trail_runtime::HardwareButton, hold_ms: u64) -> TrailResult<&'static str> {
    use trail_runtime::HardwareButton;
    // Android treats a 500 ms press as a hold. Repeated key pairs would be separate clicks.
    if hold_ms >= 500 {
        return Err(unavailable("instance_button_hold"));
    }
    match button {
        HardwareButton::VolumeUp => Ok("key VOLUME_UP"),
        HardwareButton::VolumeDown => Ok("key VOLUME_DOWN"),
        HardwareButton::CameraControl => Ok("key CAMERA"),
        _ => Err(unavailable("press_button")),
    }
}

fn key_command(key: InputKey, modifiers: &HashSet<InputKeyModifier>) -> String {
    let name = match key {
        InputKey::Return => "ENTER",
        InputKey::DeleteBackward => "DEL",
        InputKey::Tab => "TAB",
        InputKey::Escape => "ESCAPE",
        InputKey::Space => "SPACE",
        InputKey::ArrowUp => "DPAD_UP",
        InputKey::ArrowDown => "DPAD_DOWN",
        InputKey::ArrowLeft => "DPAD_LEFT",
        InputKey::ArrowRight => "DPAD_RIGHT",
    };
    let mut command = format!("key {name} 1");
    for modifier in InputKeyModifier::ordered(modifiers) {
        command.push_str(match modifier {
            InputKeyModifier::Shift => " shift",
            InputKeyModifier::Control => " ctrl",
            InputKeyModifier::Option => " alt",
            InputKeyModifier::Command => " meta",
        });
    }
    command
}

impl Control {
    pub(super) async fn perform_gesture(self: Arc<Self>, view: &Surface, gesture: Gesture) -> TrailResult<()> {
        let revision = view.revision;
        let geometry = view.observation.geometry;
        let cancel = self.running.ended.child_token();
        let _guard = cancel.clone().drop_guard();
        // Drain or cancel a live pointer even if its Session is cancelled during the hold.
        tokio::spawn(async move {
            let contact = self.contact.lock().await;
            if contact.is_some() {
                return Err(unavailable("instance_pointer_busy"));
            }
            self.exchange(async |channel| {
                let display = self.display(channel).await?;
                // The system buttons act on the instance itself. An animated list, clock or
                // keyboard can change its revision without changing where Home or Back goes.
                if needs_surface(&gesture)
                    && (display.geometry != geometry || surface::revision(channel).await? != revision)
                {
                    return Err(surface::stale_input());
                }
                if cancel.is_cancelled() {
                    return Err(disconnected());
                }
                match gesture {
                    Gesture::DoubleTap(point) => {
                        let (x, y) = display.pixels(point);
                        channel.tap(x, y).await?;
                        wait(&self.clock, 55, &cancel).await?;
                        channel.tap(x, y).await
                    }
                    Gesture::Swipe(from, to, ms) => {
                        let (x, y) = display.pixels(from);
                        let (tx, ty) = display.pixels(to);
                        channel.input(&format!("swipe {x} {y} {tx} {ty} {ms}")).await
                    }
                    Gesture::Hold(point, ms) => {
                        let plan = MultiTouchPlan::new(vec![vec![point], vec![point]], ms);
                        play(channel, &display, &self.clock, plan, &cancel).await
                    }
                    Gesture::Multi(plan) => play(channel, &display, &self.clock, plan, &cancel).await,
                    Gesture::Key(key, modifiers) => channel.input(&key_command(key, &modifiers)).await,
                    Gesture::Home => match channel.command("home").await?.as_str() {
                        "ok" | "already home" => Ok(()),
                        _ => Err(uncertain()),
                    },
                    Gesture::Shake => match channel.command("sensor shake 700").await?.as_str() {
                        "shake 700 ms" => Ok(()),
                        _ => Err(uncertain()),
                    },
                }
            })
            .await
        })
        .await
        .map_err(|_| uncertain())?
    }

    pub(super) async fn turn(&self, axis: Axis) -> TrailResult<()> {
        let contact = self.contact.lock().await;
        if contact.is_some() {
            return Err(unavailable("instance_pointer_busy"));
        }
        self.exchange(async |channel| {
            let name = axis.name();
            let result = channel.command(&format!("rotate {name}")).await?;
            if result != "unchanged" && !result.contains(&format!("({name}, rotation ")) {
                return Err(uncertain());
            }
            let deadline = monotonic_deadline(Duration::from_secs(4), self.clock.now());
            loop {
                channel.invalidate_screen();
                let view = self.display(channel).await?.geometry.viewport_in_screen_points;
                if (view.height >= view.width) == (axis == Axis::Portrait) {
                    return Ok(());
                }
                if self.clock.now() >= deadline {
                    return Err(uncertain());
                }
                self.clock.sleep_for(Duration::from_millis(35)).await;
            }
        })
        .await
    }
}

async fn wait(clock: &SharedClock, ms: u64, cancel: &CancellationToken) -> TrailResult<()> {
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(disconnected()),
        _ = clock.sleep_for(Duration::from_millis(ms)) => Ok(()),
    }
}

fn movement(display: &Display, points: &[NormalizedPoint]) -> String {
    let (x, y) = display.pixels(points[0]);
    let mut command = format!("touch move {x} {y}");
    for (finger, &point) in points.iter().enumerate().skip(1) {
        let (x, y) = display.pixels(point);
        write!(&mut command, " {finger} {x} {y}").expect("writing to a String");
    }
    command
}

async fn play(
    channel: &mut Channel,
    display: &Display,
    clock: &SharedClock,
    plan: MultiTouchPlan,
    cancel: &CancellationToken,
) -> TrailResult<()> {
    let first = plan.frames.first().ok_or_else(|| unavailable("instance_empty_path"))?;
    let last = plan.frames.last().ok_or_else(|| unavailable("instance_empty_path"))?;
    let result = async {
        for (finger, &point) in first.iter().enumerate() {
            let (x, y) = display.pixels(point);
            if finger == 0 {
                channel.input(&format!("touch down {x} {y}")).await?;
            } else {
                channel.input(&format!("touch second-down {x} {y} {finger}")).await?;
            }
        }
        let start = clock.now();
        for (index, frame) in plan.frames.iter().enumerate().skip(1) {
            let due = start.saturating_add(index as u64 * plan.frame_interval_milliseconds * 1_000_000);
            tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(disconnected()),
                _ = clock.sleep_until(due) => {}
            }
            if *frame != plan.frames[index - 1] {
                channel.input(&movement(display, frame)).await?;
            }
        }
        for (finger, &point) in last.iter().enumerate().rev() {
            let (x, y) = display.pixels(point);
            if finger == 0 {
                channel.input(&format!("touch up {x} {y}")).await?;
            } else {
                channel.input(&format!("touch second-up {x} {y} {finger}")).await?;
            }
        }
        Ok(())
    }
    .await;
    if result.is_err()
        && let Err(error) = channel.input("touch cancel 0 0").await
    {
        LOG.debug("Android gesture cancellation failed", &[("error.code", LogValue::public(error.code))]);
    }
    result
}

fn needs_surface(action: &Gesture) -> bool {
    !matches!(action, Gesture::Home | Gesture::Shake)
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn only_short_volume_and_camera_presses_are_delivered_to_the_app() {
        use trail_runtime::HardwareButton::*;
        assert_eq!(button_command(VolumeUp, 0).unwrap(), "key VOLUME_UP");
        assert_eq!(button_command(VolumeDown, 499).unwrap(), "key VOLUME_DOWN");
        assert_eq!(button_command(CameraControl, 100).unwrap(), "key CAMERA");
        for (key, hold) in [(VolumeUp, 500), (VolumeDown, 1000), (Power, 100), (Action, 100), (CameraControl, 500)] {
            assert_eq!(button_command(key, hold).unwrap_err().code, trail_base::TrailErrorCode::CapabilityUnavailable);
        }
    }

    #[test]
    fn keys_and_multi_finger_frames_are_single_commands() {
        let modifiers = HashSet::from([InputKeyModifier::Control, InputKeyModifier::Shift]);
        assert_eq!(key_command(InputKey::ArrowLeft, &modifiers), "key DPAD_LEFT 1 shift ctrl");
        let (_, display) = surface::display(r#"{"rev":5,"display":{"width":200,"height":400,"density":2}}"#).unwrap();
        let a = NormalizedPoint::new(0.0, 0.5).unwrap();
        let b = NormalizedPoint::new(1.0, 0.25).unwrap();
        assert_eq!(movement(&display, &[a, b, a]), "touch move 0 200 1 199 100 2 0 200");
    }

    #[test]
    fn system_buttons_have_no_screen_target_but_touches_still_require_the_snapshot() {
        assert!(!needs_surface(&Gesture::Home));
        assert!(features().contains(&Feature::Shake));
        assert!(!needs_surface(&Gesture::Shake));
        assert!(needs_surface(&Gesture::DoubleTap(trail_runtime::NormalizedPoint::new(0.5, 0.5).unwrap())));
    }
}
