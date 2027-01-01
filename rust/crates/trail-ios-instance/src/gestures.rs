//! One engine ticket per gesture or edit. An admission receipt never substitutes for an
//! observation of the field, link destination, or resulting screen orientation.
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use trail_base::{TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_instance::{Axis, Feature, Gesture, Surface, unavailable, uncertain};
use trail_runtime::{InputKey, InputKeyModifier, NormalizedPoint};

use crate::{Inner, surface};

fn includes(list: &Value, name: &str) -> bool {
    list.as_array().is_some_and(|entries| entries.iter().any(|v| v == name))
}

pub(super) fn features(hello: &Value) -> Vec<Feature> {
    let supports = |cmd| includes(&hello["commands"], cmd);
    let mut features = Vec::new();
    for (feature, cmd) in [
        (Feature::DoubleTap, "double_tap"),
        (Feature::Hold, "long_press"),
        (Feature::Swipe, "swipe"),
        (Feature::Drag, "pointer"),
        (Feature::MultiTouch, "multi_touch"),
        (Feature::Key, "key"),
        (Feature::Edit, "type"),
        (Feature::Replace, "fill"),
        (Feature::Link, "open"),
        (Feature::Home, "app_state"),
        (Feature::Activate, "app_state"),
    ] {
        if supports(cmd) {
            features.push(feature);
        }
    }
    if supports("rotate")
        && hello.get("orientations").is_none_or(|axes| includes(axes, "portrait") && includes(axes, "landscape"))
    {
        features.push(Feature::Rotate);
    }
    if supports("shake")
        && hello["synthetic_motion"] == true
        && hello["offline"] == true
        && hello["fidelity"]["motion"] == "simulated"
    {
        features.push(Feature::Shake);
    }
    // Without a screen of its own, the engine keeps showing the app's last picture in the background.
    if supports("app_state") && supports("lifecycle") && hello["fidelity"]["home"] == "engine_screen" {
        features.push(Feature::HomeScreen);
    }
    features
}

fn key_name(key: InputKey, modifiers: &HashSet<InputKeyModifier>, hello: &Value) -> TrailResult<&'static str> {
    use InputKey::*;
    let extend = modifiers.len() == 1 && modifiers.contains(&InputKeyModifier::Shift);
    let name = match key {
        Return if modifiers.is_empty() => "return",
        DeleteBackward if modifiers.is_empty() => "delete_backward",
        ArrowLeft if modifiers.is_empty() => "move_left",
        ArrowRight if modifiers.is_empty() => "move_right",
        ArrowLeft if extend => "select_left",
        ArrowRight if extend => "select_right",
        _ => return Err(unavailable("instance_edit_key")),
    };
    let supported = hello.get("edit_keys").map_or(matches!(key, Return | DeleteBackward), |keys| includes(keys, name));
    if supported { Ok(name) } else { Err(unavailable("instance_edit_key")) }
}

fn milliseconds(ms: u64) -> TrailResult<u64> {
    if (50..=4000).contains(&ms) {
        Ok(ms)
    } else {
        Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Use a duration between 50 and 4000 milliseconds for this iOS app.",
        ))
    }
}

pub(super) fn validate_text(text: &str, replace: bool) -> TrailResult<()> {
    if (!replace && text.is_empty()) || text.len() > 512 || text.contains('\0') {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Enter up to 512 bytes of UTF-8 text without null characters.",
        ));
    }
    Ok(())
}

impl Inner {
    pub(super) async fn mutate(self: &Arc<Self>, cmd: &'static str, args: Value) -> TrailResult<()> {
        if !self.supports(cmd) {
            return Err(unavailable("instance_command"));
        }
        let inner = self.clone();
        tokio::spawn(async move { inner.dispatch(cmd, args).await }).await.map_err(|_| uncertain())?
    }

    pub(super) async fn edit(self: &Arc<Self>, text: &str, replace: bool) -> TrailResult<()> {
        validate_text(text, replace)?;
        let geometry = self.exchange("geometry", "", json!({})).await?;
        let (_, revision) = surface::geometry(&geometry.value, None)?;
        self.mutate(if replace { "fill" } else { "type" }, json!({"revision":revision,"text":text})).await
    }

    pub(super) async fn gesture(self: &Arc<Self>, view: &Surface, gesture: Gesture) -> TrailResult<()> {
        let rect = view.observation.geometry.viewport_in_screen_points;
        let xy = |point: NormalizedPoint| {
            ((point.x * rect.width).min(rect.width.next_down()), (point.y * rect.height).min(rect.height.next_down()))
        };
        let path = |from, to| {
            let (x, y) = xy(from);
            let (tx, ty) = xy(to);
            json!({"x":x,"y":y,"to_x":tx,"to_y":ty})
        };
        let (name, mut args) = match gesture {
            Gesture::DoubleTap(point) => {
                let (x, y) = xy(point);
                ("double_tap", json!({"x":x,"y":y}))
            }
            Gesture::Hold(point, ms) => {
                let (x, y) = xy(point);
                ("long_press", json!({"x":x,"y":y,"ms":milliseconds(ms)?}))
            }
            Gesture::Swipe(from, to, ms) => {
                let mut args = path(from, to);
                args["ms"] = milliseconds(ms)?.into();
                ("swipe", args)
            }
            Gesture::Multi(plan) => {
                let first = plan.frames.first().ok_or_else(|| unavailable("instance_empty_path"))?;
                let last = plan.frames.last().ok_or_else(|| unavailable("instance_empty_path"))?;
                // This command interpolates straight lines. A rotating pinch must
                // not silently become a swipe along the endpoints' chord.
                for frame in &plan.frames {
                    for ((start, end), point) in first.iter().zip(last).zip(frame) {
                        let cross = (end.x - start.x) * (point.y - start.y) - (end.y - start.y) * (point.x - start.x);
                        if cross.abs() > 1e-8 {
                            return Err(unavailable("instance_curved_multitouch"));
                        }
                    }
                }
                let ms = milliseconds(plan.duration_milliseconds())?;
                if first.len() == 1 {
                    let mut args = path(first[0], last[0]);
                    args["ms"] = ms.into();
                    ("swipe", args)
                } else {
                    let points: Vec<_> = first.iter().zip(last).map(|(&a, &b)| path(a, b)).collect();
                    ("multi_touch", json!({"points":points,"ms":ms}))
                }
            }
            Gesture::Key(key, modifiers) => ("key", json!({"key":key_name(key, &modifiers, &self.hello)?})),
            Gesture::Home => return self.mutate("app_state", json!({"value":"background"})).await,
            Gesture::Shake => return self.mutate("shake", json!({})).await,
        };
        args["revision"] = view.revision.into();
        self.mutate(name, args).await
    }

    pub(super) async fn rotate(self: &Arc<Self>, axis: Axis) -> TrailResult<()> {
        let name = axis.name();
        if self.hello.get("orientations").is_some_and(|list| !includes(list, name)) {
            return Err(unavailable("instance_rotation_axis"));
        }
        self.mutate("rotate", json!({"orientation":name})).await?;
        let deadline = monotonic_deadline(Duration::from_secs(3), self.lease.clock.now());
        loop {
            let observation = self.exchange("geometry", "", json!({})).await?;
            let (geometry, _) = surface::geometry(&observation.value, None)?;
            let viewport = geometry.viewport_in_screen_points;
            if (viewport.height >= viewport.width) == (axis == Axis::Portrait) {
                return Ok(());
            }
            if self.lease.clock.now() >= deadline {
                return Err(uncertain());
            }
            self.lease.clock.sleep_for(Duration::from_millis(35)).await;
        }
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn gesture_support_tracks_the_current_build_and_editor() {
        let mut hint = json!({"commands":["type","key","rotate","pointer"],"orientations":["portrait"]});
        let available = features(&hint);
        assert!(available.contains(&Feature::Drag));
        assert!(!available.contains(&Feature::Rotate));
        assert!(!available.contains(&Feature::Replace));
        assert!(!available.contains(&Feature::HomeScreen));
        let mut home = json!({"commands":["app_state","lifecycle"]});
        assert!(!features(&home).contains(&Feature::HomeScreen));
        home["fidelity"] = json!({"home":"engine_screen"});
        assert!(features(&home).contains(&Feature::HomeScreen));
        let plain = HashSet::new();
        assert_eq!(key_name(InputKey::Return, &plain, &hint).unwrap(), "return");
        assert!(key_name(InputKey::ArrowLeft, &plain, &hint).is_err());
        hint["edit_keys"] = json!(["select_left", "move_left"]);
        hint["orientations"] = json!(["portrait", "landscape"]);
        assert!(features(&hint).contains(&Feature::Rotate));
        assert_eq!(
            key_name(InputKey::ArrowLeft, &HashSet::from([InputKeyModifier::Shift]), &hint).unwrap(),
            "select_left"
        );
        assert!(key_name(InputKey::ArrowLeft, &HashSet::from([InputKeyModifier::Command]), &hint).is_err());
        assert!(validate_text("", true).is_ok());
        assert!(validate_text("", false).is_err());
        assert!(validate_text(&"é".repeat(257), true).is_err());
        assert!(milliseconds(4001).is_err());
    }
}
